#!/usr/bin/env python3
"""Check reference import/preprocessing and actual VAE kernels on CPU, without models."""
from pathlib import Path
import argparse, os, shlex, subprocess, tempfile
root = Path(__file__).resolve().parents[1]
engine = root.parent / 'flux-2-swift-mlx-patched/Sources/Flux2Core'
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--static-only', action='store_true')
parser.add_argument('--build-log', type=Path)
args = parser.parse_args()
encoder = (engine/'VAE/VAEEncoder.swift').read_text()
block = (engine/'VAE/ResnetBlock.swift').read_text()
assert 'Downsample2D(channels: outChannels, padding: 0)' in encoder
assert 'IntOrPair((0, 1)), IntOrPair((0, 1))' in block
assert (root/'patches/0022-vae-reference-downsampling-alignment.patch').exists()
print('PASS: materialized VAE encoder uses asymmetric reference downsampling', flush=True)
if args.static_only: raise SystemExit(0)
logs = sorted((root/'.local-work/build-logs').glob('*-Release.log'))
log = args.build_log or (logs[-1] if logs else None)
if log is None: raise SystemExit('Build Release first or provide --build-log')
lines = [line for line in log.read_text().splitlines() if 'swiftc' in line and '-module-name Typhoonminigen ' in line]
if not lines: raise SystemExit('Missing compiler configuration in build log')
tokens = shlex.split(lines[-1]); flags=[]; i=0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [os.path.realpath(t) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i<len(tokens):
    if tokens[i] in ['-I','-F','-sdk','-target','-Xcc'] and i+1<len(tokens):
        flags += tokens[i:i+2]; i+=2
    else: i+=1
source = (engine/'Pipeline/Flux2Pipeline.swift').read_text()
def declaration(name):
    start=source.index('private func '+name+'('); brace=source.index('{',start); end=brace+1; depth=1
    while depth:
        depth+=(source[end]=='{')-(source[end]=='}'); end+=1
    return source[start:end].replace('private func','func',1)
methods='\n'.join(declaration(name) for name in ['preprocessImageForVAE','preprocessImageForVAEViaCGContext'])
with tempfile.TemporaryDirectory(prefix='typhoon-reference-checks-') as folder:
    work=Path(folder)
    (work/'mlx.metallib').symlink_to(next((root/'.build-xcode/Build/Products/Release').glob('mlx-swift_Cmlx.bundle/**/default.metallib')))
    test=work/'Checks.swift'
    test.write_text((root/'Tests/ImageEditChecks/ReferenceConditioningChecks.swift').read_text().replace('// PRODUCTION_PREPROCESSORS',methods))
    objects=[str(p) for p in (root/'.build-xcode/Build/Products/Release').glob('*.o') if p.name!='Typhoonminigen.o']
    command=['xcrun','swiftc','-O','-swift-version','6','-parse-as-library','-module-cache-path',os.environ.get('TYPHOON_CHECK_MODULE_CACHE',str(work/'cache'))]+flags
    command += [str(engine/'VAE/ResnetBlock.swift'),str(root/'Sources/Typhoonminigen/Services/ReferenceImageLoader.swift'),str(test)]+objects
    command += ['-lc++','-lsqlite3','-framework','Metal','-framework','Accelerate','-framework','MetalPerformanceShaders','-o',str(work/'checks')]
    subprocess.run(command,check=True)
    subprocess.run([str(work/'checks')],check=True,timeout=120)
