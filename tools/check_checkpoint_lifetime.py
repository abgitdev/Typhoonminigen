"""Verify checkpoint closure ownership and gradients with tiny synthetic arrays."""
import argparse, pathlib, shlex, subprocess, shutil, tempfile
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--build-log',required=True,type=pathlib.Path)
options=parser.parse_args();root=pathlib.Path(__file__).resolve().parents[1]
products=root/'.build-xcode/Build/Products/Release'
tokens=shlex.split([line for line in options.build_log.read_text().splitlines() if 'swiftc' in line and '-module-name Typhoonminigen ' in line][-1])
flags=[];i=0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [str(pathlib.Path(t).resolve()) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i<len(tokens):
 if tokens[i] in ['-I','-F','-sdk','-target','-Xcc'] and i+1<len(tokens):flags+=tokens[i:i+2];i+=2
 else:i+=1
stage=root/'.local-work/checkpoint-lifetime';stage.mkdir(parents=True,exist_ok=True)
with tempfile.TemporaryDirectory(dir=stage) as folder:
 work=pathlib.Path(folder)
 shutil.copy2(root.parent/'flux-2-swift-mlx-patched/Sources/Flux2Core/Utils/MLXCheckpoint.swift',work/'MLXCheckpoint.swift')
 executable=work/'checks'
 cmd=['xcrun','swiftc','-swift-version','6','-parse-as-library']+flags+[str(work/'MLXCheckpoint.swift'),str(root/'Tests/UXChecks/CheckpointLifetimeChecks.swift')]
 # No application/engine model code is linked or executed.
 cmd += [str(products/(name+'.o')) for name in ['MLX','Cmlx','ComplexModule','RealModule','_NumericsShims']]
 cmd += ['-lc++','-framework','Metal','-framework','Accelerate','-framework','MetalPerformanceShaders','-o',str(executable)]
 subprocess.run(cmd,check=True)
 (work/'mlx.metallib').symlink_to(next(products.glob('mlx-swift_Cmlx.bundle/**/default.metallib')))
 result=subprocess.run([str(executable)],cwd=work,capture_output=True,text=True)
 print(result.stdout);print(result.stderr[-1000:]);raise SystemExit(result.returncode)
