"""Build fast per-user offline Windows x64 MSIs (Base or Full edition) from a finished Release tree.

Features:
- Auto-appends a dedicated `LuminaScale\\` subfolder whenever the user selects a bare drive or parent
  folder (e.g. `D:\\` -> `D:\\LuminaScale\\`) in both GUI (`BrowseDlg` / `InstallDirDlg`) and silent CLI.
- Dual-Media CAB layout: `mszip` compression for executables/DLLs/assets + uncompressed raw CABs
  (`CompressionLevel="none"`) for high-entropy `.bin`/`.onnx` AI model weights -> 4x-8x faster install.
- Windows Installer 5.0 fast-install tuning (`MSIFASTINSTALL="7"`, `DISABLEADVTSHORTCUTS="1"`,
  directory-level component grouping).
- Complete uninstaller: Windows Settings / Control Panel Apps entry + Start Menu `卸载 LuminaScale`
  shortcut + clean removal of installed files, temp leftovers, shortcuts, registry keys & empty folders.
"""
import argparse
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
RAW_CAB_MAX_BYTES = 480 * 1024 * 1024  # Keep each raw model CAB <= 480 MB for fast streaming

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
    for doc in ('LICENSE', 'THIRD_PARTY_LICENSES.md'):
        doc_path = ROOT / doc
        if doc_path.is_file() and doc_path.stat().st_size > 0:
            yield doc, doc_path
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
    parser.add_argument('--version', default='1.2.0')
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

    # Pre-scan all payload files and partition Media streams:
    # - DiskId 1 (app.cab, mszip): exe/dll/param/tools/assets (compresses ~60%)
    # - DiskId 2..N (models*.cab, none): incompressible FP16 .bin/.onnx weights (NVMe-speed raw copy!)
    staged_entries = []
    seen_rel = set()
    total_src_bytes = 0
    raw_disk_id = 2
    raw_disk_bytes = 0
    max_raw_disk_id = 1

    for rel_path, src in files(crt, args.edition):
        norm_rel = rel_path.replace('\\', '/')
        if norm_rel.lower() in seen_rel:
            continue
        seen_rel.add(norm_rel.lower())
        if not src.is_file() or src.stat().st_size == 0:
            raise FileNotFoundError(src)
        sz = src.stat().st_size
        total_src_bytes += sz
        is_weight = src.suffix.lower() in ('.bin', '.onnx')
        if is_weight:
            if raw_disk_bytes > 0 and raw_disk_bytes + sz > RAW_CAB_MAX_BYTES:
                raw_disk_id += 1
                raw_disk_bytes = 0
            disk_id = raw_disk_id
            raw_disk_bytes += sz
            max_raw_disk_id = max(max_raw_disk_id, disk_id)
        else:
            disk_id = 1
        staged_entries.append((norm_rel, src, disk_id))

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

    # Dual-Media CABs: compressed app binaries + uncompressed raw weights for 4x-8x faster install
    add(product, 'Media', Id='1', Cabinet='app.cab', EmbedCab='yes', CompressionLevel='mszip')
    for mid in range(2, max_raw_disk_id + 1):
        add(product, 'Media', Id=str(mid), Cabinet=f'models{mid - 1}.cab',
            EmbedCab='yes', CompressionLevel='none')

    # Windows Installer 5.0 fast-install & Add/Remove Programs metadata
    add(product, 'Property', Id='MSIFASTINSTALL', Value='7')
    add(product, 'Property', Id='DISABLEADVTSHORTCUTS', Value='1')
    add(product, 'Property', Id='ARPURLINFOABOUT', Value='https://github.com/cxk-web/LuminaScale')
    add(product, 'Property', Id='ARPHELPLINK', Value='https://github.com/cxk-web/LuminaScale/releases/latest')
    add(product, 'Icon', Id='Lumina.ico', SourceFile=str(ROOT / 'windows/runner/resources/app_icon.ico'))
    add(product, 'Property', Id='ARPPRODUCTICON', Value='Lumina.ico')
    add(product, 'Property', Id='WIXUI_INSTALLDIR', Value='INSTALLFOLDER')
    add(product, 'Property', Id='INSTALL_DESKTOP_SHORTCUT', Value='1', Secure='yes')
    add(product, 'Property', Id='INSTALL_STARTMENU_SHORTCUT', Value='1', Secure='yes')
    add(product, 'Property', Id='INSTALLFOLDER', Secure='yes')

    saved_loc = add(product, 'Property', Id='SAVED_LOCATION', Secure='yes')
    add(saved_loc, 'RegistrySearch', Id='ReadLocation', Root='HKCU',
        Key=r'Software\LuminaScale\Installer', Name='Location', Type='raw', Win64='yes')

    # Restore previous install location BEFORE CostFinalize (Type 51 SetProperty) so both
    # upgrades and uninstall RemoveFolders resolve all child paths cleanly, while still letting
    # explicit CLI INSTALLFOLDER="..." override it.
    add(product, 'CustomAction', Id='RestoreSavedLocation',
        Property='INSTALLFOLDER', Value='[SAVED_LOCATION]')
    # Guarantee a dedicated `LuminaScale\` subfolder even for manual typing or silent CLI installs
    add(product, 'CustomAction', Id='EnsureLuminaSubfolder',
        Directory='INSTALLFOLDER', Value=r'[INSTALLFOLDER]LuminaScale' + '\\')
    ui_seq = add(product, 'InstallUISequence')
    add(ui_seq, 'Custom', Action='RestoreSavedLocation', After='AppSearch').text = (
        r'NOT INSTALLFOLDER AND SAVED_LOCATION'
    )
    exec_seq = add(product, 'InstallExecuteSequence')
    add(exec_seq, 'Custom', Action='RestoreSavedLocation', After='AppSearch').text = (
        r'NOT INSTALLFOLDER AND SAVED_LOCATION'
    )
    add(exec_seq, 'Custom', Action='EnsureLuminaSubfolder', After='CostFinalize').text = (
        r'NOT Installed AND NOT (INSTALLFOLDER ~>< "\LuminaScale")'
    )

    ui = add(product, 'UI')
    add(ui, 'UIRef', Id='WixUI_InstallDir')

    # Custom target-folder dialog: exact WixUI_InstallDir layout + auto-subfolder hint +
    # optional Desktop & Start Menu shortcut checkboxes (default checked).
    dlg = add(ui, 'Dialog', Id='LuminaInstallDirDlg', Width='370', Height='270',
              Title='[ProductName] 安装程序')
    add(dlg, 'Control', Id='Next', Type='PushButton', X='236', Y='243', Width='56', Height='17',
        Default='yes', Text='下一步(&N)')
    add(dlg, 'Control', Id='Back', Type='PushButton', X='180', Y='243', Width='56', Height='17',
        Text='上一步(&B)')
    add(dlg, 'Control', Id='Cancel', Type='PushButton', X='304', Y='243', Width='56', Height='17',
        Cancel='yes', Text='取消')
    add(dlg, 'Control', Id='Description', Type='Text', X='25', Y='23', Width='280', Height='15',
        Transparent='yes', NoPrefix='yes',
        Text='单击“下一步”安装到默认文件夹或单击“更改”选择其他位置。')
    add(dlg, 'Control', Id='Title', Type='Text', X='15', Y='6', Width='200', Height='15',
        Transparent='yes', NoPrefix='yes', Text=r'{\WixUI_Font_Title}目标文件夹与快捷方式')
    add(dlg, 'Control', Id='BannerBitmap', Type='Bitmap', X='0', Y='0', Width='370', Height='44',
        TabSkip='no', Text='WixUI_Bmp_Banner')
    add(dlg, 'Control', Id='BannerLine', Type='Line', X='0', Y='44', Width='370', Height='0')
    add(dlg, 'Control', Id='BottomLine', Type='Line', X='0', Y='234', Width='370', Height='0')
    add(dlg, 'Control', Id='FolderLabel', Type='Text', X='20', Y='58', Width='320', Height='16',
        NoPrefix='yes', Text='[ProductName] 安装位置（选择任意目录均会自动创建 LuminaScale 文件夹）:')
    add(dlg, 'Control', Id='Folder', Type='PathEdit', X='20', Y='78', Width='320', Height='18',
        Property='WIXUI_INSTALLDIR', Indirect='yes')
    add(dlg, 'Control', Id='ChangeFolder', Type='PushButton', X='20', Y='102', Width='56', Height='17',
        Text='更改(&C)...')
    add(dlg, 'Control', Id='ShortcutHint', Type='Text', X='20', Y='138', Width='320', Height='15',
        NoPrefix='yes', Text='快捷方式选项:')
    add(dlg, 'Control', Id='DesktopShortcutCheck', Type='CheckBox', X='20', Y='158', Width='320', Height='18',
        Property='INSTALL_DESKTOP_SHORTCUT', CheckBoxValue='1',
        Text='在桌面创建 LuminaScale 快捷方式')
    add(dlg, 'Control', Id='StartMenuShortcutCheck', Type='CheckBox', X='20', Y='180', Width='320', Height='18',
        Property='INSTALL_STARTMENU_SHORTCUT', CheckBoxValue='1',
        Text='在开始菜单创建 LuminaScale 快捷方式（含一键卸载入口）')

    # Dialog navigation & live auto-append `LuminaScale\` logic
    add(ui, 'Publish', Dialog='WelcomeDlg', Control='Next',
        Event='[INSTALLFOLDER]', Value=r'[INSTALLFOLDER]LuminaScale' + '\\', Order='5').text = (
        r'NOT Installed AND INSTALLFOLDER AND NOT (INSTALLFOLDER ~>< "\LuminaScale")'
    )
    add(ui, 'Publish', Dialog='WelcomeDlg', Control='Next',
        Event='SetTargetPath', Value='[WIXUI_INSTALLDIR]', Order='6').text = (
        r'NOT Installed AND INSTALLFOLDER'
    )
    add(ui, 'Publish', Dialog='WelcomeDlg', Control='Next',
        Event='NewDialog', Value='LuminaInstallDirDlg', Order='10').text = 'NOT Installed'
    add(ui, 'Publish', Dialog='VerifyReadyDlg', Control='Back',
        Event='NewDialog', Value='LuminaInstallDirDlg', Order='10').text = 'NOT Installed'

    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='Back',
        Event='NewDialog', Value='WelcomeDlg', Order='1').text = '1'
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='Cancel',
        Event='SpawnDialog', Value='CancelDlg', Order='1').text = '1'
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='ChangeFolder',
        Event='[_BrowseProperty]', Value='[WIXUI_INSTALLDIR]', Order='1').text = '1'
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='ChangeFolder',
        Event='SpawnDialog', Value='BrowseDlg', Order='2').text = '1'
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='ChangeFolder',
        Event='[INSTALLFOLDER]', Value=r'[INSTALLFOLDER]LuminaScale' + '\\', Order='3').text = (
        r'NOT (INSTALLFOLDER ~>< "\LuminaScale")'
    )
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='ChangeFolder',
        Event='SetTargetPath', Value='[WIXUI_INSTALLDIR]', Order='4').text = '1'

    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='Next',
        Event='SetTargetPath', Value='[WIXUI_INSTALLDIR]', Order='1').text = '1'
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='Next',
        Event='[INSTALLFOLDER]', Value=r'[INSTALLFOLDER]LuminaScale' + '\\', Order='2').text = (
        r'NOT (INSTALLFOLDER ~>< "\LuminaScale")'
    )
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='Next',
        Event='SetTargetPath', Value='[WIXUI_INSTALLDIR]', Order='3').text = (
        r'INSTALLFOLDER ~>< "\LuminaScale"'
    )
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='Next',
        Event='DoAction', Value='WixUIValidatePath', Order='4').text = 'NOT WIXUI_DONTVALIDATEPATH'
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='Next',
        Event='SpawnDialog', Value='InvalidDirDlg', Order='5').text = (
        'NOT WIXUI_DONTVALIDATEPATH AND WIXUI_INSTALLDIR_VALID<>"1"'
    )
    add(ui, 'Publish', Dialog='LuminaInstallDirDlg', Control='Next',
        Event='NewDialog', Value='VerifyReadyDlg', Order='6').text = (
        'WIXUI_DONTVALIDATEPATH OR WIXUI_INSTALLDIR_VALID="1"'
    )

    root = add(product, 'Directory', Id='TARGETDIR', Name='SourceDir')
    local = add(root, 'Directory', Id='LocalAppDataFolder')
    programs = add(local, 'Directory', Id='UserPrograms', Name='Programs')
    home = add(programs, 'Directory', Id='INSTALLFOLDER', Name='LuminaScale')
    feature = add(product, 'Feature', Id='Core', Title='LuminaScale', Level='1')
    dirs = {'.': home}

    def directory(path: str):
        if path not in dirs:
            parent = directory(Path(path).parent.as_posix())
            dirs[path] = add(parent, 'Directory', Id='D' + str(len(dirs)), Name=Path(path).name)
        return dirs[path]

    # Group files by directory so each folder becomes ONE Component (cuts Registry & MSI DB overhead ~70%)
    files_by_dir = {}
    for norm_rel, src, disk_id in staged_entries:
        parent_rel = Path(norm_rel).parent.as_posix()
        files_by_dir.setdefault(parent_rel, []).append((norm_rel, src, disk_id))

    comp_count = 0
    for parent_rel, entries in sorted(files_by_dir.items()):
        dir_node = directory(parent_rel)
        uid = uuid.uuid5(UPGRADE, f'dir-comp:{args.edition}:{parent_rel.lower()}')
        cid = 'C' + uid.hex
        comp = add(dir_node, 'Component', Id=cid, Guid=str(uid), Win64='yes')
        add(comp, 'RegistryValue', Root='HKCU', Key=r'Software\LuminaScale\Installer',
            Name=cid, Type='integer', Value='1', KeyPath='yes')
        add(feature, 'ComponentRef', Id=cid)
        comp_count += 1
        for norm_rel, src, disk_id in entries:
            fid = 'AppExe' if norm_rel == 'lumina_scale.exe' else 'F' + uuid.uuid5(UPGRADE, norm_rel.lower()).hex
            file_el = add(
                comp, 'File',
                Id=fid,
                Name=Path(norm_rel).name,
                Source=str(src),
                DiskId=str(disk_id),
                Checksum='yes' if norm_rel == 'lumina_scale.exe' else 'no',
            )
            if src.suffix.lower() in ('.otf', '.ttf'):
                file_el.set('DefaultLanguage', '0')

    # Clean uninstall component: persist install path, purge runtime temp/log files & remove empty folders
    # Order RemoveFolder IDs deepest-first (99 - depth) so leaf folders are always deleted before parents.
    cleanup_uid = uuid.uuid5(UPGRADE, 'cleanup-empty-folders')
    cleanup_cid = 'C' + cleanup_uid.hex
    cleanup = add(home, 'Component', Id=cleanup_cid, Guid=str(cleanup_uid), Win64='yes')
    add(cleanup, 'RegistryValue', Root='HKCU', Key=r'Software\LuminaScale\Installer',
        Name='Location', Value='[INSTALLFOLDER]', Type='string', KeyPath='yes')
    add(cleanup, 'RegistryValue', Root='HKCU', Key=r'Software\LuminaScale\Installer',
        Name='ProductCode', Value='[ProductCode]', Type='string')
    add(cleanup, 'RemoveFile', Id='RemoveTempFiles', Name='*.tmp', On='uninstall')
    add(cleanup, 'RemoveFile', Id='RemoveLogFiles', Name='*.log', On='uninstall')
    depth_sorted_dirs = sorted(
        dirs.items(),
        key=lambda kv: (0 if kv[0] == '.' else kv[0].count('/') + 1, kv[0]),
        reverse=True,
    )
    for idx, (rel_dir, directory_node) in enumerate(depth_sorted_dirs):
        key = directory_node.get('Id')
        add(cleanup, 'RemoveFolder', Id=f'Rem{idx:03d}_{key}', Directory=key, On='uninstall')
    add(cleanup, 'RemoveFolder', Id='Rem999_UserPrograms', Directory='UserPrograms', On='uninstall')
    add(feature, 'ComponentRef', Id=cleanup_cid)

    # Start Menu folder (`LuminaScale` + `卸载 LuminaScale`) — user-selectable checkbox
    pm_root = add(root, 'Directory', Id='ProgramMenuFolder')
    pm_app = add(pm_root, 'Directory', Id='AppMenuFolder', Name='LuminaScale')
    pm_uid = uuid.uuid5(UPGRADE, 'start-menu-shortcuts')
    pm_cid = 'C' + pm_uid.hex
    pm_comp = add(pm_app, 'Component', Id=pm_cid, Guid=str(pm_uid), Win64='yes')
    add(pm_comp, 'Condition').text = 'INSTALL_STARTMENU_SHORTCUT = "1"'
    add(pm_comp, 'RegistryValue', Root='HKCU', Key=r'Software\LuminaScale\Installer',
        Name='StartMenuShortcuts', Type='integer', Value='1', KeyPath='yes')
    add(pm_comp, 'Shortcut', Id='StartMenuLaunch', Name='LuminaScale',
        Description='LuminaScale AI 超分、补帧与离线音频工坊',
        Target='[INSTALLFOLDER]lumina_scale.exe', WorkingDirectory='INSTALLFOLDER', Icon='Lumina.ico')
    add(pm_comp, 'Shortcut', Id='StartMenuUninstall', Name='卸载 LuminaScale',
        Description='从计算机卸载 LuminaScale',
        Target='[System64Folder]msiexec.exe', Arguments='/x [ProductCode]', Icon='Lumina.ico')
    add(pm_comp, 'RemoveFolder', Id='RemoveAppMenuFolder', On='uninstall')
    add(feature, 'ComponentRef', Id=pm_cid)

    # Desktop shortcut — user-selectable checkbox
    dt_dir = add(root, 'Directory', Id='DesktopFolder')
    dt_uid = uuid.uuid5(UPGRADE, 'desktop-shortcut')
    dt_cid = 'C' + dt_uid.hex
    dt_comp = add(dt_dir, 'Component', Id=dt_cid, Guid=str(dt_uid), Win64='yes')
    add(dt_comp, 'Condition').text = 'INSTALL_DESKTOP_SHORTCUT = "1"'
    add(dt_comp, 'RegistryValue', Root='HKCU', Key=r'Software\LuminaScale\Installer',
        Name='DesktopShortcut', Type='integer', Value='1', KeyPath='yes')
    add(dt_comp, 'Shortcut', Id='DesktopLaunch', Name='LuminaScale',
        Description='LuminaScale AI 超分、补帧与离线音频工坊',
        Target='[INSTALLFOLDER]lumina_scale.exe', WorkingDirectory='INSTALLFOLDER', Icon='Lumina.ico')
    add(feature, 'ComponentRef', Id=dt_cid)

    src_wxs = OUT / f'LuminaScale-{edition_tag}.wxs'
    ET.ElementTree(wix).write(src_wxs, encoding='utf-8', xml_declaration=True)
    obj = src_wxs.with_suffix('.wixobj')
    cabs_dir = OUT / f'cabs-{edition_tag}-v2'
    cabs_dir.mkdir(exist_ok=True, parents=True)
    print(
        f'[{edition_tag}] [LuminaInstallDirDlg+Checkboxes] Staging {len(staged_entries)} files in {comp_count} dir components '
        f'({total_src_bytes / 1048576:.1f} MB uncompressed, {max_raw_disk_id} embedded CABs)...'
    )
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
