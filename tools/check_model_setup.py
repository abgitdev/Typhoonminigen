import argparse, os, pathlib, shlex, shutil, subprocess, tempfile
parser = argparse.ArgumentParser(description="Check model setup with isolated files and the actual engine modules.")
parser.add_argument("--build-log", required=True, type=pathlib.Path)
parser.add_argument("--live", action="store_true")
parser.add_argument("--output", type=pathlib.Path)
parser.add_argument("--network-metadata", action="store_true")
parser.add_argument("--checks-only", action="store_true", help="Skip repeated UI renders after the functional checks.")
parser.add_argument("--window-free", action="store_true", help="Functional checks only: no window snapshots, no MLX pipeline preflight, no renders.")
options = parser.parse_args()
root = pathlib.Path.cwd()
products = root / '.build-xcode/Build/Products/Release'
log = options.build_log.read_text()
lines = [line for line in log.splitlines() if 'swiftc' in line and '-module-name Typhoonminigen ' in line]
if not lines: raise SystemExit('Missing compiler configuration')
tokens = shlex.split(lines[-1]); args=[]
i=0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [os.path.realpath(t) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i<len(tokens):
    if tokens[i] in ['-I','-F','-sdk','-target','-Xcc'] and i+1<len(tokens):
        args += tokens[i:i+2]; i+=2
    else: i+=1
with tempfile.TemporaryDirectory(prefix='typhoon-model-setup-') as folder:
    work=pathlib.Path(folder)
    sources = ['Localization/L10n.swift','Services/ByteFormat.swift','Services/StoredPath.swift','Services/AppOperationGate.swift','Models/ActionMessage.swift','Models/ModelTier.swift','Models/QualityPreset.swift','Models/ModelBundleSelection.swift','Models/ModelArtifactDetails.swift','Models/ModelGenerationProfile.swift','Services/ModelSourceCatalog.swift','Services/ModelTensorCompatibility.swift','Models/ModelSetupCatalog.swift','Models/ModelGenerationProfile+Catalog.swift','Models/ModelSegmentationCatalog.swift','Models/VisionModelCatalog.swift','Services/ModelImportService.swift','Services/ExternalModelStore.swift','Services/ExternalModelValidation.swift','Services/SingleFileMaterializer.swift','Services/ResumableDownloader.swift','Services/ModelInstallService.swift','ViewModels/ModelSetupController.swift','Models/AppAppearance.swift','App/AppVersion.swift','Views/DesignSystem/Theme.swift','Views/DesignSystem/Atoms.swift','Views/Models/ModelsView.swift']
    sources += ["Services/AppRuntime.swift", "Services/PreservedJSON.swift", "Services/FileDigest.swift", "Services/ReferenceSize.swift"]
    sources += ["Views/Generate/ImageSelectionModelOfferView.swift"]
    sources = list(dict.fromkeys(sources))
    cmd=['xcrun','swiftc','-j','4','-swift-version','6','-parse-as-library','-D','MODEL_SETUP_CHECKS']+args
    # Delegate tests share a file with the private production delegates; no visibility changes.
    combined = work/'DownloadDelegates.swift'
    downloader = (root/'Sources/Typhoonminigen/Services/ResumableDownloader.swift').read_text()
    assert downloader.count('let cfg = URLSessionConfiguration.default') == 1
    # Replace only the transport, keeping the complete production transfer/recovery flow.
    downloader = downloader.replace('let cfg = URLSessionConfiguration.default', 'let cfg = URLSessionConfiguration.ephemeral; cfg.protocolClasses = [SyntheticTransferProtocol.self]')
    combined.write_text(downloader + '\n' + (root/'Tests/ModelSetupChecks/DownloadChecks.swift').read_text())
    cmd += [str(root/'Sources/Typhoonminigen'/s) for s in sources if s != 'Services/ResumableDownloader.swift'] + [str(combined)]
    cmd += [str(root/'Tests/ModelSetupChecks/ModelSetupChecks.swift'), str(root/'Tests/ExternalModelChecks/ModelTensorFixtures.swift')]
    cmd += [str(p) for p in products.glob('*.o') if p.name != 'Typhoonminigen.o']
    cmd += ['-lc++','-lsqlite3','-framework','Metal','-framework','Accelerate','-framework','MetalPerformanceShaders','-o',str(work/'checks')]
    build = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if build.returncode:
        print(build.stdout)
        raise SystemExit(build.returncode)
    (work/'fixtures').mkdir()
    resources = work/'FixtureResources.bundle'
    resources.mkdir()
    shutil.copytree(root/'Sources/Typhoonminigen/Resources/Localization', resources/'Localization')
    shutil.copytree(root/'Sources/Typhoonminigen/Resources/ThirdPartyNotices', resources/'ThirdPartyNotices')
    output = options.output or root/'.local-work/models-v3/renders'
    binary = work/'checks'
    if options.live:
        bundle = work/'Typhoon Models Check.app'
        executable = bundle/'Contents/MacOS/ModelsCheck'
        executable.parent.mkdir(parents=True)
        binary.rename(executable)
        (bundle/'Contents/Info.plist').write_text('<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.typhoon.models-check</string><key>CFBundleExecutable</key><string>ModelsCheck</string><key>CFBundleName</key><string>Typhoon Models Check</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>')
        binary = executable
        print('FIXTURE_APP: '+str(bundle), flush=True)
    environment = dict(os.environ, TYPHOON_MODEL_SETUP_RESOURCES=str(resources))
    subprocess.run([str(binary),str(work/'fixtures'),str(output)] + (['live'] if options.live else ['network-metadata'] if options.network_metadata else ['window-free'] if options.window_free else ['checks-only'] if options.checks_only else []), check=True, env=environment)
