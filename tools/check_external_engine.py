import argparse, pathlib, shlex, subprocess, tempfile
parser = argparse.ArgumentParser(description="Check external-model loader integration against an existing Release build.")
parser.add_argument("--build-log", required=True, type=pathlib.Path)
options = parser.parse_args()
root = pathlib.Path.cwd()
products = root / '.build-xcode/Build/Products/Release'
log = options.build_log.read_text()
lines = [line for line in log.splitlines() if 'swiftc' in line and '-module-name Typhoonminigen ' in line]
if not lines: raise SystemExit('Missing compiler configuration')
tokens = shlex.split(lines[-1]); args=[]
i=0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [str(pathlib.Path(t).resolve()) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i<len(tokens):
    if tokens[i] in ['-I','-F','-sdk','-target','-Xcc'] and i+1<len(tokens):
        args += tokens[i:i+2]; i+=2
    else: i+=1
with tempfile.TemporaryDirectory(prefix='typhoon-engine-checks-') as folder:
    work=pathlib.Path(folder)
    sources = ['Services/StoredPath.swift','Services/PreservedJSON.swift','Services/AppOperationGate.swift','Localization/L10n.swift','Services/ByteFormat.swift','Models/ModelBundleSelection.swift','Models/ModelArtifactDetails.swift','Models/ModelGenerationProfile.swift','Services/ModelSourceCatalog.swift','Services/ModelTensorCompatibility.swift','Models/ModelSegmentationCatalog.swift','Models/VisionModelCatalog.swift','Services/ModelImportService.swift','Services/ExternalModelStore.swift','Services/ExternalModelValidation.swift','Services/SingleFileMaterializer.swift']
    cmd=['xcrun','swiftc','-swift-version','6','-parse-as-library','-D','ENGINE_CHECKS']+args
    cmd += [str(root/'Sources/Typhoonminigen'/s) for s in sources]
    cmd += [str(root/'Tests/ExternalModelChecks/ExternalModelChecks.swift'), str(root/'Tests/ExternalModelChecks/ModelTensorFixtures.swift'), str(root/'Tests/ExternalModelChecks/ModelProvenanceChecks.swift')]
    cmd += [str(p) for p in products.glob('*.o') if p.name != 'Typhoonminigen.o']
    cmd += ['-lc++','-lsqlite3','-framework','Metal','-framework','Accelerate','-framework','MetalPerformanceShaders','-o',str(work/'checks')]
    build = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if build.returncode:
        print(build.stdout)
        raise SystemExit(build.returncode)
    (work/'fixtures').mkdir()
    subprocess.run([str(work/'checks'),str(work/'fixtures')],check=True)
