"""Build per-user offline Windows x64 MSIs (Base or Full edition) from a finished Release tree."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import uuid
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'build/setup'
APP = ROOT / 'build/windows/x64/runner/Release'
UPGRADE = uuid.UUID('8a95708a-c53f-4e8c-85bd-4d78f40d4737')

# Core starter packs included in Base Edition (fast download + full feature set + recognition engine)
BASE_NCNN_PACKS = (
    'upscayl-lite-4x',
    'realesr-general-wdn-v3',
    'high-fidelity-4x',
    'ultramix-balanced-4x',
    'realesr-animevideov3',
    'realcugan-se',
    'realcugan-pro',
    'realplksr-4x',
    'rife-v4',
    'rife-v4.6',
)

# Extra downloaded ncnn/restore/RIFE packs bundled into Full Edition
EXTRA_NCNN_PACKS = (
    'realesrgan-x4plus',
    'realesrgan-x4plus-anime',
    'ultrasharp-4x',
    'remacri-4x',
    '4x-nmkd-siax',
    '4x-lsdir',
    '4x-nomos8k-sc',
    'digital-art-4x',
    'waifu2x-cunet',
    '1x-fatality-restore',
    'esdnet-uhdm-demoire',
    'rife-v4.25',
    'rife-v4.25-lite',
    'rife-v4.26',
    'face-codeformer',
)

# ONNX model packs (DirectML GPU) bundled into Full Edition alongside .runtimes/onnxruntime
FULL_ONNX_PACKS = (
    'uvr-kim-vocal-2',
    'rgt-4x-onnx',
    'swinir-m-4x-onnx',
    'ultrasharp-v2-4x-onnx',
)

add = ET.SubElement


def _iter_ncnn_pack(pack_dir: Path, name: str):
    """Yields validated (.param + .bin) pairs inside a model directory, ignoring .tmp."""
    if not pack_dir.is_dir():
        raise FileNotFoundError(pack_dir)
    params = {}
    bins = {}
    for f in sorted(pack_dir.iterdir()):
        if not f.is_file() or f.stat().st_size == 0 or f.name.endswith('.tmp'):
            continue
        if f.name.endswith('.param'):
            if f.open('rb').read(7) != b'7767517':
                raise ValueError(f'Invalid ncnn param magic: {f}')
            params[f.name[:-6]] = f
        elif f.name.endswith('.bin'):
            bins[f.name[:-4]] = f
    if not params or set(params.keys()) != set(bins.keys()):
        raise ValueError(f'Incomplete ncnn pack: {name} (params={set(params)}, bins={set(bins)})')
    for stem in sorted(params):
        yield f'starter_models/{name}/{params[stem].name}', params[stem]
        yield f'starter_models/{name}/{bins[stem].name}', bins[stem]


def files(crt: Path, edition: str):
    for file in (
        'lumina_scale.exe', 'lumina_core.dll', 'lumina_ncnn.dll',
        'flutter_windows.dll', 'native_assets.json', 'libmpv-2.dll',
        'libEGL.dll', 'libGLESv2.dll', 'zlib.dll', 'd3dcompiler_47.dll',
        'media_kit_libs_windows_video_plugin.dll', 'media_kit_video_plugin.dll',
    ):
        yield file, APP / file
    for f in sorted((APP / 'data').rglob('*')):
        if f.is_file():
            yield f.relative_to(APP).as_posix(), f
    for directory in ('Microsoft.VC143.CRT', 'Microsoft.VC143.OpenMP'):
        dlls = sorted((crt / directory).glob('*.dll'))
        if not dlls:
            raise FileNotFoundError(crt / directory)
        for f in dlls:
            yield f.name, f
    ff_exe = None
    for tool in ('ffmpeg.exe', 'ffprobe.exe'):
        exe = Path(shutil.which(tool) or tool).resolve()
        ff_exe = exe
        yield 'tools/' + tool, exe
    assert ff_exe is not None
    yield 'tools/FFmpeg-LICENSE.txt', ff_exe.parents[1] / 'LICENSE'
    yield 'tools/FFmpeg-README.txt', ff_exe.parents[1] / 'README.txt'

    cache_root = ROOT / 'models_cache'

    # 1. Core ncnn SR & RIFE packs (included in both Base and Full)
    for name in BASE_NCNN_PACKS:
        yield from _iter_ncnn_pack(cache_root / name, name)

    # 2. Dual-brain semantic recognition engine (always included in Base & Full!)
    sem_dir = cache_root / 'semantic-mobileclip2-s0'
    yield from _iter_ncnn_pack(sem_dir, 'semantic-mobileclip2-s0')
    prompts_json = sem_dir / 'prompts.json'
    if not prompts_json.is_file() or prompts_json.stat().st_size == 0:
        raise FileNotFoundError(prompts_json)
    yield 'starter_models/semantic-mobileclip2-s0/prompts.json', prompts_json

    # 3. Audio Studio RNNoise speech denoise model (0.28 MB, included in Base & Full!)
    rnn_file = cache_root / 'rnnoise-models' / 'sh.rnnn'
    if rnn_file.is_file() and rnn_file.stat().st_size > 0:
        yield 'starter_models/rnnoise-models/sh.rnnn', rnn_file

    if edition == 'full':
        # 4. All extra downloaded ncnn SR, restoration, demoire, RIFE & CodeFormer packs
        for name in EXTRA_NCNN_PACKS:
            yield from _iter_ncnn_pack(cache_root / name, name)

        # 5. ONNX GPU models (UVR Kim_Vocal_2 + RGT / SwinIR / UltraSharpV2)
        for name in FULL_ONNX_PACKS:
            pack_dir = cache_root / name
            if not pack_dir.is_dir():
                raise FileNotFoundError(pack_dir)
            onnx_files = [
                f for f in sorted(pack_dir.iterdir())
                if f.is_file() and f.name.endswith('.onnx') and f.stat().st_size > 0
            ]
            if not onnx_files:
                raise FileNotFoundError(f'No .onnx files in {pack_dir}')
            for f in onnx_files:
                yield f'starter_models/{name}/{f.name}', f

        # 6. ONNX Runtime + DirectML GPU DLLs so UVR & ONNX SR run offline out of the box
        ort_dir = cache_root / '.runtimes' / 'onnxruntime'
        if not ort_dir.is_dir():
            raise FileNotFoundError(ort_dir)
        for dll in sorted(ort_dir.glob('*.dll')):
            if dll.stat().st_size > 0:
                yield f'starter_models/.runtimes/onnxruntime/{dll.name}', dll


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--wix', type=Path, default=OUT / 'toolset')
    parser.add_argument('--crt', type=Path)
    parser.add_argument('--version', default='1.0.0')
    parser.add_argument(
        '--edition',
        choices=('base', 'full'),
        default='base',
        help='base = starter models + recognition + RNNoise; full = all downloaded models + ONNX DirectML',
    )
    args = parser.parse_args()
    crt = args.crt or max(Path(os.environ['ProgramFiles']).glob(
        'Microsoft Visual Studio/2022/*/VC/Redist/MSVC/14.*/x64'))
    OUT.mkdir(exist_ok=True, parents=True)
    edition_tag = 'Full' if args.edition == 'full' else 'Base'
    dest = ROOT / 'dist' / f'LuminaScale-{args.version}-x64-{edition_tag}-Setup.msi'
    dest.parent.mkdir(exist_ok=True)
    staged = OUT / f'LuminaScale-{edition_tag}.msi'
    product_name = f'LuminaScale ({edition_tag})' if args.edition == 'full' else 'LuminaScale'

    wix = ET.Element('Wix', xmlns='http://schemas.microsoft.com/wix/2006/wi')
    product = add(
        wix, 'Product',
        Id=str(uuid.uuid5(UPGRADE, f'{args.version}-{args.edition}')),
        Name=product_name, Language='2052', Codepage='936',
        Version=args.version, Manufacturer='cxk-web',
        UpgradeCode=str(UPGRADE),
    )
    add(product, 'Package', InstallerVersion='500', Compressed='yes',
        InstallScope='perUser', SummaryCodepage='936')
    add(product, 'MajorUpgrade', DowngradeErrorMessage='已安装较新版本的 LuminaScale。',
        Schedule='afterInstallInitialize')
    add(product, 'MediaTemplate', EmbedCab='yes', CompressionLevel='mszip',
        MaximumUncompressedMediaSize='180')
    add(product, 'Icon', Id='Lumina.ico', SourceFile=str(ROOT / 'windows/runner/resources/app_icon.ico'))
    add(product, 'Property', Id='ARPPRODUCTICON', Value='Lumina.ico')
    add(product, 'Property', Id='WIXUI_INSTALLDIR', Value='INSTALLFOLDER')
    location = add(product, 'Property', Id='INSTALLFOLDER', Secure='yes')
    add(location, 'RegistrySearch', Id='ReadLocation', Root='HKCU',
        Key=r'Software\LuminaScale\Installer', Name='Location', Type='raw', Win64='yes')
    ui = add(product, 'UI')
    add(ui, 'UIRef', Id='WixUI_InstallDir')
    for dialog, btn, target in [
        ('WelcomeDlg', 'Next', 'InstallDirDlg'),
        ('InstallDirDlg', 'Back', 'WelcomeDlg'),
    ]:
        add(ui, 'Publish', Dialog=dialog, Control=btn, Event='NewDialog', Value=target,
            Order='10').text = 'NOT Installed'

    root = add(product, 'Directory', Id='TARGETDIR', Name='SourceDir')
    local = add(root, 'Directory', Id='LocalAppDataFolder')
    programs = add(local, 'Directory', Id='UserPrograms', Name='Programs')
    home = add(programs, 'Directory', Id='INSTALLFOLDER', Name='LuminaScale')
    feature = add(product, 'Feature', Id='Core', Title='LuminaScale', Level='1')
    dirs = {'.': home}

    def component(parent, path):
        uid = uuid.uuid5(UPGRADE, path.lower())
        cid = 'C' + uid.hex
        c = add(parent, 'Component', Id=cid, Guid=str(uid), Win64='yes')
        add(c, 'RegistryValue', Root='HKCU', Key=r'Software\LuminaScale\Installer',
            Name=cid, Type='integer', Value='1', KeyPath='yes')
        add(feature, 'ComponentRef', Id=cid)
        return c

    def directory(path):
        if path not in dirs:
            parent = directory(Path(path).parent.as_posix())
            dirs[path] = add(parent, 'Directory', Id='D' + str(len(dirs)), Name=Path(path).name)
        return dirs[path]

    file_count = 0
    total_src_bytes = 0
    for path, src in files(crt, args.edition):
        if not src.is_file() or src.stat().st_size == 0:
            raise FileNotFoundError(src)
        file_count += 1
        total_src_bytes += src.stat().st_size
        c = component(directory(Path(path).parent.as_posix()), path)
        file_el = add(
            c, 'File',
            Id='AppExe' if path == 'lumina_scale.exe' else 'F' + c.get('Id'),
            Name=Path(path).name, Source=str(src),
            Checksum='yes' if path.endswith(('.exe', '.dll')) else 'no',
        )
        if src.suffix.lower() in ('.otf', '.ttf'):
            file_el.set('DefaultLanguage', '0')

    cleanup = component(home, 'EmptyFolders')
    add(cleanup, 'RegistryValue', Root='HKCU', Key=r'Software\LuminaScale\Installer',
        Name='Location', Value='[INSTALLFOLDER]', Type='string')
    add(cleanup, 'RemoveFolder', Id='RemoveEmptyPrograms', Directory='UserPrograms', On='uninstall')
    for directory_node in reversed(list(dirs.values())):
        key = directory_node.get('Id')
        add(cleanup, 'RemoveFolder', Id='Remove' + key, Directory=key, On='uninstall')
    for folder in ('ProgramMenuFolder', 'DesktopFolder'):
        c = component(add(root, 'Directory', Id=folder), folder)
        add(c, 'Shortcut', Id='Link' + folder, Name='LuminaScale',
            Target='[INSTALLFOLDER]lumina_scale.exe', WorkingDirectory='INSTALLFOLDER', Icon='Lumina.ico')

    src_wxs = OUT / f'LuminaScale-{edition_tag}.wxs'
    ET.ElementTree(wix).write(src_wxs, encoding='utf-8', xml_declaration=True)
    obj = src_wxs.with_suffix('.wixobj')
    cabs_dir = OUT / f'cabs-{edition_tag}'
    cabs_dir.mkdir(exist_ok=True, parents=True)
    print(f'[{edition_tag}] Staging {file_count} files ({total_src_bytes / 1048576:.1f} MB uncompressed)...')
    subprocess.run([args.wix / 'candle.exe', '-nologo', '-arch', 'x64', '-out', obj, src_wxs], check=True)
    subprocess.run(
        [args.wix / 'light.exe', '-nologo', '-ext', 'WixUIExtension',
         '-cultures:zh-cn', '-cc', cabs_dir, '-ct', '4', '-out', staged, obj],
        check=True,
    )
    staged.replace(dest)
    print(f'[{edition_tag}] Built {dest} ({dest.stat().st_size} bytes / {dest.stat().st_size / 1048576:.2f} MB)')


if __name__ == '__main__':
    main()
